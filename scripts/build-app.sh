#!/bin/bash
# Builds build/Disk Cleaner.app (release, ad-hoc signed).
set -euo pipefail
cd "$(dirname "$0")/.."

APP="build/Disk Cleaner.app"
CONFIG="${CONFIG:-release}"

echo "▸ Building (${CONFIG})…"
swift build -c "${CONFIG}"
BIN_DIR="$(swift build -c "${CONFIG}" --show-bin-path)"

echo "▸ Assembling ${APP}…"
rm -rf "${APP}"
mkdir -p "${APP}/Contents/MacOS" "${APP}/Contents/Resources"
cp "${BIN_DIR}/DiskCleaner" "${APP}/Contents/MacOS/DiskCleaner"
cp Resources/Info.plist "${APP}/Contents/Info.plist"

echo "▸ Rendering icon…"
ICON_WORK="$(mktemp -d)"
trap 'rm -rf "${ICON_WORK}"' EXIT
swift scripts/make-icon.swift "${ICON_WORK}/icon.png"
ICONSET="${ICON_WORK}/AppIcon.iconset"
mkdir -p "${ICONSET}"
for s in 16 32 128 256 512; do
  sips -z $s $s "${ICON_WORK}/icon.png" --out "${ICONSET}/icon_${s}x${s}.png" >/dev/null
  sips -z $((s * 2)) $((s * 2)) "${ICON_WORK}/icon.png" --out "${ICONSET}/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "${ICONSET}" -o "${APP}/Contents/Resources/AppIcon.icns"

echo "▸ Signing (ad-hoc)…"
codesign --force --sign - "${APP}"

echo "✓ Done: ${APP}"
echo "  Run:     open \"${APP}\""
echo "  Install: cp -R \"${APP}\" /Applications/"
