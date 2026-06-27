#!/bin/bash
set -euo pipefail

APP_NAME="工具箱"
BUNDLE_ID="com.toolbox.app"
BUILD_DIR="$(dirname "$0")"
SRC_DIR="$BUILD_DIR/Toolbox"
APP_BUNDLE="$BUILD_DIR/$APP_NAME.app"
BINARY="$APP_BUNDLE/Contents/MacOS/Toolbox"
TARGET="arm64-apple-macos14.2"

SOURCES=(
  "$SRC_DIR/App/MissionControlProApp.swift"
  "$SRC_DIR/App/AppDelegate.swift"
  "$SRC_DIR/Audio/AudioAppDetector.swift"
  "$SRC_DIR/Audio/AudioProcessMonitor.swift"
  "$SRC_DIR/Audio/AudioVolumeService.swift"
  "$SRC_DIR/Audio/ProcessTapController.swift"
  "$SRC_DIR/Audio/SystemVolumeService.swift"
  "$SRC_DIR/Core/DockAXInspector.swift"
  "$SRC_DIR/Core/HighlightOverlayManager.swift"
  "$SRC_DIR/Core/KeyboardInterceptor.swift"
  "$SRC_DIR/Core/MissionControlDetector.swift"
  "$SRC_DIR/Core/WindowActionExecutor.swift"
  "$SRC_DIR/Core/WindowArrangementExecutor.swift"
  "$SRC_DIR/Core/WindowArrangementManager.swift"
  "$SRC_DIR/Core/WindowHoverTracker.swift"
  "$SRC_DIR/Core/ScrollWheelFlipper.swift"
  "$SRC_DIR/EdgeDock/EdgeDockCoordinator.swift"
  "$SRC_DIR/EdgeDock/EdgeDockSession.swift"
  "$SRC_DIR/EdgeDock/EdgeDockView.swift"
  "$SRC_DIR/EdgeDock/EdgeDockPeekOverlay.swift"
  "$SRC_DIR/Models/AppSettings.swift"
  "$SRC_DIR/Models/AudioApp.swift"
  "$SRC_DIR/Models/HoverWindow.swift"
  "$SRC_DIR/Overlay/ArrangementOverlayWindow.swift"
  "$SRC_DIR/Overlay/HighlightOverlayWindow.swift"
  "$SRC_DIR/Overlay/HighlightView.swift"
  "$SRC_DIR/Overlay/SnapLayoutsOverlayView.swift"
  "$SRC_DIR/Services/AccessibilityService.swift"
  "$SRC_DIR/Services/AutoLaunchService.swift"
  "$SRC_DIR/Services/SettingsService.swift"
  "$SRC_DIR/UI/AppVolumeRow.swift"
  "$SRC_DIR/UI/FeatureToggleView.swift"
  "$SRC_DIR/UI/MenuBarController.swift"
  "$SRC_DIR/UI/PermissionGuideView.swift"
  "$SRC_DIR/UI/PopoverView.swift"
  "$SRC_DIR/UI/SystemVolumeRow.swift"
  "$SRC_DIR/UI/VolumeControlView.swift"
  "$SRC_DIR/UI/WindowArrangementView.swift"
  "$SRC_DIR/Utils/CGWindowHelpers.swift"
  "$SRC_DIR/Utils/Logger.swift"
)

# Kill running app
pkill -f "$APP_NAME" 2>/dev/null || true
sleep 0.5

# Clean and create app bundle
rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS"
mkdir -p "$APP_BUNDLE/Contents/Resources"

# Copy Info.plist
cp "$SRC_DIR/Info.plist" "$APP_BUNDLE/Contents/Info.plist"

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
  -framework CoreAudio \
  -framework AudioToolbox \
  -O \
  -o "$BINARY" \
  "${SOURCES[@]}"

echo "Build succeeded: $BINARY"

# Code sign (fixed certificate)
SIGNING_IDENTITY="${TOOLBOX_SIGNING_IDENTITY:-Toolbox Developer}"
codesign --force --sign "$SIGNING_IDENTITY" "$APP_BUNDLE" 2>/dev/null
echo "Code signed ($SIGNING_IDENTITY)"

# Run if requested
if [[ "${1:-}" == "run" ]]; then
  echo "Launching $APP_NAME..."
  open "$APP_BUNDLE"
fi
