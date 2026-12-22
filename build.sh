#!/bin/bash
# Builds build/BetterSim.app. With --install it also replaces ~/Applications/BetterSim.app and relaunches it.
#
# macOS ties permissions like Accessibility to an app's signature. The app is signed with your Apple Development
# certificate if you have one, so it keeps them when you rebuild. Without one it's signed ad hoc, and has to be allowed
# again after every build. BETTERSIM_SIGN_IDENTITY picks another certificate, or - for ad hoc.
set -euo pipefail
cd "$(dirname "$0")"

swift build -c release
BIN_DIR="$(swift build -c release --show-bin-path)"
APP="build/BetterSim.app"
IDENTITY="${BETTERSIM_SIGN_IDENTITY:-$(security find-identity -v -p codesigning 2>/dev/null | awk '/"Apple Development:/ { print $2; exit }')}"
IDENTITY="${IDENTITY:--}"
MONITOR="build/BetterSimNetworkMonitor.dylib"
CAMERA="build/BetterSimCamera.dylib"

# The network monitor and the camera are loaded into simulator apps, so they're built for the iOS simulator.
mkdir -p build
xcrun -sdk iphonesimulator clang -dynamiclib -fobjc-arc -arch arm64 -arch x86_64 -mios-simulator-version-min=15.0 \
  -framework Foundation -o "$MONITOR" Monitor/BetterSimNetworkMonitor.m
xcrun -sdk iphonesimulator clang -dynamiclib -fobjc-arc -arch arm64 -arch x86_64 -mios-simulator-version-min=15.0 \
  -framework Foundation -framework AVFoundation -framework CoreGraphics -framework CoreImage -framework CoreMedia \
  -framework CoreVideo -framework ImageIO -framework QuartzCore -framework UIKit -framework UniformTypeIdentifiers -framework Vision \
  -o "$CAMERA" Monitor/BetterSimCamera.m Monitor/BetterSimCameraMovie.m Monitor/BetterSimCameraPicker.m
codesign --force --sign - "$MONITOR"
codesign --force --sign - "$CAMERA"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/BetterSim" "$APP/Contents/MacOS/BetterSim"
cp "$MONITOR" "$CAMERA" "$APP/Contents/Resources/"
cp Info.plist "$APP/Contents/Info.plist"
xattr -cr "$APP"
codesign --force --sign "$IDENTITY" "$APP"

if [[ "${1:-}" == "--install" ]]; then
  pkill -x BetterSim || true
  while pgrep -x BetterSim >/dev/null; do sleep 0.1; done
  mkdir -p "$HOME/Applications"
  rm -rf "$HOME/Applications/BetterSim.app"
  ditto "$APP" "$HOME/Applications/BetterSim.app"
  open "$HOME/Applications/BetterSim.app"
fi
