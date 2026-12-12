#!/bin/bash
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_DIR="$ROOT_DIR/build/中文字幕生成器.app"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources/bin"
cp "$ROOT_DIR/Info.plist" "$APP_DIR/Contents/Info.plist"
cp "$ROOT_DIR/Resources/AppIcon.icns" "$APP_DIR/Contents/Resources/AppIcon.icns"
cp "$ROOT_DIR/Resources/Whisper.cpp-LICENSE.txt" "$APP_DIR/Contents/Resources/Whisper.cpp-LICENSE.txt"
cp "$ROOT_DIR/Resources/bin/whisper-cli" "$APP_DIR/Contents/Resources/bin/whisper-cli"
swiftc -target arm64-apple-macosx13.0 -parse-as-library -O "$ROOT_DIR/Sources/main.swift" "$ROOT_DIR/Sources/Qwen.swift" -o "$APP_DIR/Contents/MacOS/CantoSub" -framework SwiftUI -framework AppKit -framework UniformTypeIdentifiers -framework AVFoundation -framework CoreMedia -framework CryptoKit -framework Security
codesign --force --sign - "$APP_DIR/Contents/Resources/bin/whisper-cli"
codesign --force --deep --sign - "$APP_DIR"
codesign --verify --deep --strict "$APP_DIR"
echo "Built: $APP_DIR"
