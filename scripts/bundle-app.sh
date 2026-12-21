#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
DIST_DIR="$ROOT_DIR/dist"
APP_DIR="$DIST_DIR/SkillX.app"
CREATE_DMG=false

for arg in "$@"; do
  case "$arg" in
    --dmg) CREATE_DMG=true ;;
    *) echo "Unknown argument: $arg"; exit 1 ;;
  esac
done

echo "==> Building SkillXApp (release)..."
cd "$ROOT_DIR"
swift build -c release --product SkillXApp

BIN_PATH="$(swift build -c release --show-bin-path)/SkillXApp"
if [[ ! -x "$BIN_PATH" ]]; then
  echo "Error: Release binary not found at $BIN_PATH"
  exit 1
fi

echo "==> Assembling $APP_DIR..."
rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"

cp "$BIN_PATH" "$APP_DIR/Contents/MacOS/SkillXApp"
chmod +x "$APP_DIR/Contents/MacOS/SkillXApp"
cp "$ROOT_DIR/Packaging/Info.plist" "$APP_DIR/Contents/Info.plist"
cp -R "$ROOT_DIR/Sources/SkillXApp/Resources/AgentIcons" "$APP_DIR/Contents/Resources/AgentIcons"
SWIFTPM_BUNDLE="$(dirname "$BIN_PATH")/SkillX_SkillXApp.bundle"
if [[ -d "$SWIFTPM_BUNDLE" ]]; then
  cp -R "$SWIFTPM_BUNDLE" "$APP_DIR/Contents/Resources/"
fi

echo "==> Generating AppIcon.icns..."
ICONSET_DIR="$(mktemp -d)/AppIcon.iconset"
mkdir -p "$ICONSET_DIR"
swift - "$ICONSET_DIR" <<'SWIFT'
import AppKit
import CoreGraphics

let iconsetPath = CommandLine.arguments[1]
let sizes: [(Int, String)] = [
    (16, "icon_16x16.png"),
    (32, "icon_16x16@2x.png"),
    (32, "icon_32x32.png"),
    (64, "icon_32x32@2x.png"),
    (128, "icon_128x128.png"),
    (256, "icon_128x128@2x.png"),
    (256, "icon_256x256.png"),
    (512, "icon_256x256@2x.png"),
    (512, "icon_512x512.png"),
    (1024, "icon_512x512@2x.png")
]

for (px, filename) in sizes {
    let size = CGSize(width: px, height: px)
    let rep = NSBitmapImageRep(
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
    )!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

    let rect = CGRect(origin: .zero, size: size)
    let corner = CGFloat(px) * 0.22
    let bgPath = NSBezierPath(roundedRect: rect.insetBy(dx: CGFloat(px) * 0.04, dy: CGFloat(px) * 0.04), xRadius: corner, yRadius: corner)
    let gradient = NSGradient(
        starting: NSColor(srgbRed: 0.14, green: 0.20, blue: 0.42, alpha: 1.0),
        ending: NSColor(srgbRed: 0.09, green: 0.11, blue: 0.17, alpha: 1.0)
    )!
    gradient.draw(in: bgPath, angle: -60)

    // Three stacked skill layers glyph
    let strokeW = max(1.5, CGFloat(px) * 0.045)
    let colors: [NSColor] = [
        NSColor(srgbRed: 0.506, green: 0.549, blue: 0.973, alpha: 0.95), // Indigo (ak)
        NSColor(srgbRed: 0.231, green: 0.510, blue: 0.965, alpha: 0.95), // Blue (accent)
        NSColor(srgbRed: 0.133, green: 0.773, blue: 0.369, alpha: 1.00)  // Emerald (SkillX)
    ]
    for (idx, color) in colors.enumerated() {
        let cy = CGFloat(px) * (0.34 + CGFloat(idx) * 0.16)
        let w = CGFloat(px) * 0.50
        let h = CGFloat(px) * 0.16
        let cx = CGFloat(px) * 0.50
        let diamond = NSBezierPath()
        diamond.move(to: CGPoint(x: cx, y: cy + h / 2))
        diamond.line(to: CGPoint(x: cx + w / 2, y: cy))
        diamond.line(to: CGPoint(x: cx, y: cy - h / 2))
        diamond.line(to: CGPoint(x: cx - w / 2, y: cy))
        diamond.close()
        color.withAlphaComponent(0.28).setFill()
        diamond.fill()
        color.setStroke()
        diamond.lineWidth = strokeW
        diamond.lineJoinStyle = .round
        diamond.stroke()
    }

    NSGraphicsContext.restoreGraphicsState()
    if let png = rep.representation(using: .png, properties: [:]) {
        try png.write(to: URL(fileURLWithPath: "\(iconsetPath)/\(filename)"))
    }
}
SWIFT

iconutil -c icns "$ICONSET_DIR" -o "$APP_DIR/Contents/Resources/AppIcon.icns"
rm -rf "$(dirname "$ICONSET_DIR")"

echo "==> Ad-hoc signing $APP_DIR..."
codesign --force --deep --sign - "$APP_DIR"

echo "==> Built: $APP_DIR"

if [[ "$CREATE_DMG" == "true" ]]; then
  DMG_PATH="$DIST_DIR/SkillX.dmg"
  DMG_STAGING="$(mktemp -d)"
  trap 'rm -rf "$DMG_STAGING"' EXIT
  cp -R "$APP_DIR" "$DMG_STAGING/SkillX.app"
  ln -s /Applications "$DMG_STAGING/Applications"
  rm -f "$DMG_PATH"
  echo "==> Creating $DMG_PATH..."
  hdiutil create -volname "SkillX" -srcfolder "$DMG_STAGING" -ov -format UDZO "$DMG_PATH"
  echo "==> Created: $DMG_PATH"
fi
