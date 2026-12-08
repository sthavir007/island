#!/bin/zsh
# Builds ~/Applications/Island.app (Spotify in the notch) and starts it at login.
set -e
cd "$(dirname "$0")"
APP=~/Applications/Island.app
mkdir -p .build
swiftc -O -swift-version 5 -target arm64-apple-macos26.0 main.swift -o .build/Island
pkill -x Island 2>/dev/null || true
rm -rf "$APP"; mkdir -p "$APP/Contents/MacOS"
cp .build/Island "$APP/Contents/MacOS/Island"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>com.sthavir.island</string>
  <key>CFBundleName</key><string>Island</string>
  <key>CFBundleExecutable</key><string>Island</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>LSUIElement</key><true/>
  <key>NSAppSleepDisabled</key><true/>
  <key>NSAppleEventsUsageDescription</key><string>Island shows and controls the song playing in Spotify.</string>
</dict></plist>
PLIST
# Apple Development cert keeps the Spotify (Automation) permission across rebuilds; else ad-hoc
SIGN_ID=$(security find-identity -v -p codesigning | grep -m1 "Apple Development" | awk '{print $2}')
codesign --force -s "${SIGN_ID:--}" "$APP"
PL=~/Library/LaunchAgents/com.sthavir.island.plist
cat > $PL <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>com.sthavir.island</string>
  <key>ProgramArguments</key><array><string>$APP/Contents/MacOS/Island</string></array>
  <key>RunAtLoad</key><true/>
  <!-- relaunch after a crash, but not after "Quit Island" (clean exit) -->
  <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
  <key>ThrottleInterval</key><integer>5</integer>
  <key>ProcessType</key><string>Interactive</string>
</dict></plist>
PLIST
launchctl bootout gui/$(id -u)/com.sthavir.island 2>/dev/null || true
launchctl bootstrap gui/$(id -u) $PL
echo "built $APP"
