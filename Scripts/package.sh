#!/bin/bash
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
"$ROOT_DIR/Scripts/build.sh"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$ROOT_DIR/Info.plist")"
APP_DIR="$ROOT_DIR/build/中文字幕生成器.app"
PKG_FILE="$ROOT_DIR/build/中文字幕生成器-v${VERSION}.pkg"
productbuild --component "$APP_DIR" /Applications --product "$ROOT_DIR/Scripts/installer-requirements.plist" --version "$VERSION" "$PKG_FILE"
if [ -n "${INSTALLER_SIGNING_IDENTITY:-}" ]; then
  SIGNED_PKG="$ROOT_DIR/build/中文字幕生成器-v${VERSION}-signed.pkg"
  productsign --sign "$INSTALLER_SIGNING_IDENTITY" "$PKG_FILE" "$SIGNED_PKG"
  echo "Signed package: $SIGNED_PKG"
else
  echo "Unsigned package: $PKG_FILE"
fi
