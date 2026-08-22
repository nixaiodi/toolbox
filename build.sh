#!/bin/bash
set -euo pipefail

# ============================================================
# 工具箱构建脚本
#
# 版本命名规则：
#   CFBundleShortVersionString = 主版本号（如 1.1.2）
#   CFBundleVersion            = mmddhh（月日时，如 080316 = 8月3日16时）
#   每次发版前在 Toolbox/Info.plist 中同时更新这两个字段。
#
# 构建完成后需替换 /Applications/工具箱.app
# ============================================================

APP_NAME="工具箱"
BUNDLE_ID="com.toolbox.app"
BUILD_DIR="$(dirname "$0")"
SRC_DIR="$BUILD_DIR/Toolbox"
APP_BUNDLE="$BUILD_DIR/$APP_NAME.app"
BINARY="$APP_BUNDLE/Contents/MacOS/Toolbox"
TARGET="arm64-apple-macos14.2"
COMPATIBILITY_TEST_BINARY="${TMPDIR:-/tmp}/toolbox-edgedock-compatibility-tests"

# Dynamically collect all Swift sources under Toolbox/.
# New files are picked up automatically (no manual registration needed).
# Tests/ lives at the repo root, outside SRC_DIR, so it is naturally excluded.
SOURCES=()
while IFS= read -r f; do SOURCES+=("$f"); done < <(find "$SRC_DIR" -name "*.swift" -type f | sort)
if [[ ${#SOURCES[@]} -eq 0 ]]; then
  echo "error: no Swift sources found under $SRC_DIR" >&2
  exit 1
fi

# Optimization flags: Release by default; TOOLBOX_DEBUG=1 enables #if DEBUG code paths.
SWIFT_OPTS=(-O)
if [[ "${TOOLBOX_DEBUG:-}" == "1" ]]; then
  SWIFT_OPTS=(-D DEBUG -O)
  echo "Debug mode: -D DEBUG enabled (debug logging active)"
fi

# Run the pure compatibility regression check before touching the running app.
# This protects the Xiaomi jump-peek rule from being silently removed during
# later EdgeDock refactors.
swiftc \
  "$SRC_DIR/EdgeDock/EdgeDockWindowCompatibility.swift" \
  "$BUILD_DIR/Tests/EdgeDockWindowCompatibilityTests.swift" \
  -o "$COMPATIBILITY_TEST_BINARY"
"$COMPATIBILITY_TEST_BINARY"
rm -f "$COMPATIBILITY_TEST_BINARY"

# Kill running app (match the executable path precisely, not any command line
# that merely contains the app name — avoids killing unrelated processes).
pkill -f "$APP_NAME.app/Contents/MacOS/Toolbox" 2>/dev/null || true
sleep 0.5

# Clean and create app bundle
rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS"
mkdir -p "$APP_BUNDLE/Contents/Resources"

# Copy Info.plist
cp "$SRC_DIR/Info.plist" "$APP_BUNDLE/Contents/Info.plist"

# ============================================================
# 版本号硬性规则（李工 2026-08-21 明确，构建脚本机械强制）：
#   1. CFBundleShortVersionString（主版本号，当前 2.0.0）未经李工明确允许，
#      任何人都不得修改——本脚本永不改写该字段。
#   2. CFBundleVersion（括号中的时间戳）= 月日时分 (mmddhhmm)，
#      每次打包由本脚本自动盖为当前时间，例如 08211634 = 8月21日16时34分。
# 只盖打包产物内的副本，不回写源 Info.plist，避免构建造成 git 噪音；
# 源文件中的 CFBundleVersion 仅为占位，以产物内的盖章为准。
# ============================================================
BUILD_STAMP="$(date +%m%d%H%M)"
plutil -replace CFBundleVersion -string "$BUILD_STAMP" "$APP_BUNDLE/Contents/Info.plist"
echo "Build stamp: ${BUILD_STAMP}（主版本号保持 $(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP_BUNDLE/Contents/Info.plist" 2>/dev/null || echo '未知') 不变）"

# Copy AppIcon
ICON_SRC="$SRC_DIR/Resources/AppIcon.icns"
if [[ -f "$ICON_SRC" ]]; then
  cp "$ICON_SRC" "$APP_BUNDLE/Contents/Resources/"
fi

# Compile
echo "Compiling ${#SOURCES[@]} Swift files..."
swiftc \
  -target "$TARGET" \
  -sdk "$(xcrun --show-sdk-path)" \
  -framework Cocoa \
  "${SWIFT_OPTS[@]}" \
  -o "$BINARY" \
  "${SOURCES[@]}"

echo "Build succeeded: $BINARY"

# Code sign (fixed certificate; errors must be visible, never swallowed)
SIGNING_IDENTITY="${TOOLBOX_SIGNING_IDENTITY:-Toolbox Developer}"
codesign --force --sign "$SIGNING_IDENTITY" "$APP_BUNDLE"
echo "Code signed ($SIGNING_IDENTITY)"

# Run if requested
if [[ "${1:-}" == "run" ]]; then
  echo "Launching $APP_NAME..."
  open "$APP_BUNDLE"
fi
