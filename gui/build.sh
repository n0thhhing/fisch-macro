#!/bin/zsh
# Builds gui/FischMenu.app (floating collapsible HUD, no Dock icon).  Run:  ./gui/build.sh && open gui/FischMenu.app
cd "${0:A:h}" || exit 1
app=FischMenu.app; rm -rf $app; mkdir -p $app/Contents/MacOS
swiftc -parse-as-library -O FischMenu.swift -o $app/Contents/MacOS/FischMenu || exit 1
cat > $app/Contents/Info.plist <<P
<?xml version="1.0" encoding="UTF-8"?><!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>CFBundleName</key><string>FischMenu</string><key>CFBundleExecutable</key><string>FischMenu</string>
<key>CFBundleIdentifier</key><string>local.fisch.menu</string><key>CFBundlePackageType</key><string>APPL</string>
<key>LSUIElement</key><true/><key>LSMinimumSystemVersion</key><string>26.0</string><key>NSAppleEventsUsageDescription</key><string>Starts the Fisch macro in Terminal.</string></dict></plist>
P
codesign --force -s - $app && echo "built gui/$app"
