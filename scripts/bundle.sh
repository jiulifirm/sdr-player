#!/usr/bin/env bash
# Builds a self-contained release bundle at build/SDR Player.app
set -euo pipefail

cd "$(dirname "$0")/.."
VERSION="${VERSION:-0.1.0}"
APP="build/SDR Player.app"

if [[ ! -f Resources/AppIcon.icns ]]; then
  echo "▶ Generating Resources/AppIcon.icns"
  mkdir -p Resources
  swift scripts/make_icon.swift Resources
fi

echo "▶ swift build -c release"
swift build -c release --product sdr-player

BIN="$(swift build -c release --show-bin-path)/sdr-player"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Frameworks"
cp "$BIN" "$APP/Contents/MacOS/sdr-player"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
if [[ -d Resources/Earth ]]; then
  cp -R Resources/Earth "$APP/Contents/Resources/Earth"
fi

# Bundle librtlsdr and libusb so the .app runs standalone in /Applications without Homebrew path coupling.
RTLSDR_ORIG="$(otool -L "$APP/Contents/MacOS/sdr-player" | awk '/librtlsdr/{print $1; exit}')"
if [[ -n "$RTLSDR_ORIG" && -f "$RTLSDR_ORIG" ]]; then
  cp -L "$RTLSDR_ORIG" "$APP/Contents/Frameworks/librtlsdr.0.dylib"
  chmod 755 "$APP/Contents/Frameworks/librtlsdr.0.dylib"
  install_name_tool -id "@executable_path/../Frameworks/librtlsdr.0.dylib" "$APP/Contents/Frameworks/librtlsdr.0.dylib"
  install_name_tool -change "$RTLSDR_ORIG" "@executable_path/../Frameworks/librtlsdr.0.dylib" "$APP/Contents/MacOS/sdr-player"

  LIBUSB_ORIG="$(otool -L "$APP/Contents/Frameworks/librtlsdr.0.dylib" | awk '/libusb/{print $1; exit}')"
  if [[ -n "$LIBUSB_ORIG" && -f "$LIBUSB_ORIG" ]]; then
    cp -L "$LIBUSB_ORIG" "$APP/Contents/Frameworks/libusb-1.0.0.dylib"
    chmod 755 "$APP/Contents/Frameworks/libusb-1.0.0.dylib"
    install_name_tool -id "@executable_path/../Frameworks/libusb-1.0.0.dylib" "$APP/Contents/Frameworks/libusb-1.0.0.dylib"
    install_name_tool -change "$LIBUSB_ORIG" "@executable_path/../Frameworks/libusb-1.0.0.dylib" "$APP/Contents/Frameworks/librtlsdr.0.dylib"
  fi
fi

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>SDR Player</string>
  <key>CFBundleDisplayName</key><string>SDR Player</string>
  <key>CFBundleIdentifier</key><string>com.jiulifirm.sdr-player</string>
  <key>CFBundleExecutable</key><string>sdr-player</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${VERSION}</string>
  <key>CFBundleVersion</key><string>${VERSION}</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSPrincipalClass</key><string>NSApplication</string>
</dict>
</plist>
PLIST

for dylib in "$APP/Contents/Frameworks/"*.dylib; do
  [[ -f "$dylib" ]] && codesign --force --sign - "$dylib" >/dev/null 2>&1 || true
done
codesign --force --deep --sign - "$APP" >/dev/null 2>&1 || true
echo "✅ 已生成：$APP"
echo "   运行：open \"$APP\"   安装：cp -R \"$APP\" /Applications/"
