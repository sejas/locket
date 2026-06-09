#!/usr/bin/env bash
# Build Locket via SwiftPM and assemble a signed .app bundle.
# Usage: scripts/build-app.sh [debug|release]
#
# Output goes to ~/.locket/build (NOT the repo): the repo lives under iCloud
# Desktop&Documents sync, whose fileprovider daemon re-adds com.apple.FinderInfo
# xattrs and races codesign. ~/.locket is outside that sync, so signing is clean.
set -euo pipefail

CONFIG="${1:-debug}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "${ROOT}"

APP_NAME="Locket"
BUNDLE_ID="com.sejas.locket"
SIGN_IDENTITY="Locket Dev"
OUT_DIR="${HOME}/.locket/build"
APP="${OUT_DIR}/${APP_NAME}.app"

echo "> swift build (${CONFIG})..."
swift build -c "${CONFIG}"

BIN="$(swift build -c "${CONFIG}" --show-bin-path)/${APP_NAME}"
[ -f "${BIN}" ] || { echo "x binary not found at ${BIN}"; exit 1; }

echo "> assembling ${APP}..."
mkdir -p "${OUT_DIR}"
rm -rf "${APP}"
mkdir -p "${APP}/Contents/MacOS" "${APP}/Contents/Resources"
cp "${BIN}" "${APP}/Contents/MacOS/${APP_NAME}"
cp Resources/Info.plist "${APP}/Contents/Info.plist"
xattr -cr "${APP}"

echo "> codesign (identity: ${SIGN_IDENTITY})..."
codesign --force \
  --sign "${SIGN_IDENTITY}" \
  --entitlements Resources/Locket.entitlements \
  --identifier "${BUNDLE_ID}" \
  "${APP}"

echo "> verifying signature..."
codesign --verify --verbose=2 "${APP}"
codesign --display --verbose=2 "${APP}" 2>&1 | grep -E 'Identifier|Authority' || true

# Double-clickable symlink in ~/Applications (Finder/Launchpad/Spotlight/Dock).
mkdir -p "${HOME}/Applications"
ln -sfn "${APP}" "${HOME}/Applications/${APP_NAME}.app"

echo "OK built ${APP}"
echo "Run: open ${APP}   (or double-click ~/Applications/${APP_NAME}.app)"