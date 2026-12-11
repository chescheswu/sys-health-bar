#!/usr/bin/env bash
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_BUNDLE="/Applications/SysHealthBar.app"
CONTENTS_DIR="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"
EXECUTABLE="$MACOS_DIR/SysHealthBar"
LAUNCH_AGENT_DIR="$HOME/Library/LaunchAgents"
LAUNCH_AGENT_PLIST="$LAUNCH_AGENT_DIR/com.syshealthbar.app.plist"

echo "[1/5] Preparing bundle directories..."
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR" "$LAUNCH_AGENT_DIR"

echo "[2/5] Compiling Sources/main.swift..."
swiftc -O -whole-module-optimization -swift-version 5 \
  "$PROJECT_DIR/Sources/main.swift" \
  -o "$EXECUTABLE"

echo "[3/5] Writing Info.plist & generating AppIcon.icns..."
cat > "$CONTENTS_DIR/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>zh_CN</string>
  <key>CFBundleDisplayName</key>
  <string>SysHealthBar</string>
  <key>CFBundleExecutable</key>
  <string>SysHealthBar</string>
  <key>CFBundleIconFile</key>
  <string>AppIcon</string>
  <key>CFBundleIdentifier</key>
  <string>com.syshealthbar.app</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>SysHealthBar</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>1.0.0</string>
  <key>CFBundleVersion</key>
  <string>1</string>
  <key>LSMinimumSystemVersion</key>
  <string>14.0</string>
  <key>LSUIElement</key>
  <true/>
  <key>NSHighResolutionCapable</key>
  <true/>
</dict>
</plist>
PLIST

ICONSET_DIR="$(mktemp -d /tmp/SysHealthBar.XXXXXX)/AppIcon.iconset"
mkdir -p "$ICONSET_DIR"

swift - "$ICONSET_DIR" <<'SWIFT'
import Cocoa

let outDir = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let sizes: [(String, Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024),
]

for (filename, px) in sizes {
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: px,
        pixelsHigh: px,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ) else { continue }

    rep.size = NSSize(width: px, height: px)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

    let s = CGFloat(px) / 64.0
    let bgRect = NSRect(x: 4 * s, y: 4 * s, width: 56 * s, height: 56 * s)
    let squircle = NSBezierPath(roundedRect: bgRect, xRadius: 13.5 * s, yRadius: 13.5 * s)
    squircle.addClip()

    let topColor = NSColor(srgbRed: 0x2b / 255.0, green: 0x2e / 255.0, blue: 0x36 / 255.0, alpha: 1.0)
    let botColor = NSColor(srgbRed: 0x14 / 255.0, green: 0x16 / 255.0, blue: 0x1a / 255.0, alpha: 1.0)
    let grad = NSGradient(starting: botColor, ending: topColor)!
    grad.draw(in: bgRect, angle: 90)

    let borderRect = NSRect(x: 4.5 * s, y: 4.5 * s, width: 55 * s, height: 55 * s)
    let borderPath = NSBezierPath(roundedRect: borderRect, xRadius: 13.0 * s, yRadius: 13.0 * s)
    NSColor.white.withAlphaComponent(0.14).setStroke()
    borderPath.lineWidth = max(1.0, 1.0 * s)
    borderPath.stroke()

    let halo = NSBezierPath(ovalIn: NSRect(x: 12 * s, y: 12 * s, width: 40 * s, height: 40 * s))
    NSColor.white.withAlphaComponent(0.18).setStroke()
    halo.lineWidth = max(1.0, 1.2 * s)
    halo.stroke()

    let ring = NSBezierPath(ovalIn: NSRect(x: 19.5 * s, y: 19.5 * s, width: 25 * s, height: 25 * s))
    NSColor.white.setStroke()
    ring.lineWidth = max(1.2, 2.8 * s)
    ring.stroke()

    let pulse = NSBezierPath()
    pulse.move(to: NSPoint(x: 23.2 * s, y: 31.6 * s))
    pulse.line(to: NSPoint(x: 27.6 * s, y: 31.6 * s))
    pulse.line(to: NSPoint(x: 30.0 * s, y: 37.0 * s))
    pulse.line(to: NSPoint(x: 33.6 * s, y: 26.6 * s))
    pulse.line(to: NSPoint(x: 36.2 * s, y: 31.6 * s))
    pulse.line(to: NSPoint(x: 40.8 * s, y: 31.6 * s))
    pulse.lineWidth = max(1.1, 2.6 * s)
    pulse.lineCapStyle = .round
    pulse.lineJoinStyle = .round
    NSColor.white.setStroke()
    pulse.stroke()

    NSGraphicsContext.restoreGraphicsState()

    if let pngData = rep.representation(using: .png, properties: [:]) {
        try pngData.write(to: outDir.appendingPathComponent(filename))
    }
}
SWIFT

iconutil -c icns "$ICONSET_DIR" -o "$RESOURCES_DIR/AppIcon.icns"
/usr/bin/trash "$(dirname "$ICONSET_DIR")"

echo "[4/5] Signing bundle and writing LaunchAgent..."
codesign --force --sign - "$APP_BUNDLE"

cat > "$LAUNCH_AGENT_PLIST" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>com.syshealthbar.app</string>
  <key>ProgramArguments</key>
  <array>
    <string>/Applications/SysHealthBar.app/Contents/MacOS/SysHealthBar</string>
  </array>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <false/>
  <key>LimitLoadToSessionType</key>
  <string>Aqua</string>
  <key>ProcessType</key>
  <string>Interactive</string>
</dict>
</plist>
PLIST

echo "[5/5] Restarting SysHealthBar..."
pkill -x SysHealthBar || true
sleep 0.4
open "$APP_BUNDLE"

echo "Done: $APP_BUNDLE"
