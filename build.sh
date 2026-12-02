#!/bin/zsh
set -e
cd "$(dirname "$0")"
APP="Media Viewer.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
# Universal binary: Apple Silicon + Intel
TMP=$(mktemp -d)
for arch in arm64 x86_64; do
  swiftc -O -target $arch-apple-macos13.0 MediaViewer.swift -o "$TMP/MediaViewer-$arch" \
    -framework AppKit -framework AVKit -framework AVFoundation -framework ImageIO
done
lipo -create "$TMP/MediaViewer-arm64" "$TMP/MediaViewer-x86_64" -output "$APP/Contents/MacOS/MediaViewer"
rm -rf "$TMP"
cat > "$APP/Contents/Info.plist" <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleName</key><string>Media Viewer</string>
<key>CFBundleDisplayName</key><string>Media Viewer</string>
<key>CFBundleIdentifier</key><string>local.mediaviewer</string>
<key>CFBundleExecutable</key><string>MediaViewer</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>LSMinimumSystemVersion</key><string>13.0</string>
<key>NSHighResolutionCapable</key><true/>
<key>CFBundleDocumentTypes</key><array><dict>
  <key>CFBundleTypeRole</key><string>Viewer</string>
  <key>LSItemContentTypes</key><array><string>public.folder</string><string>public.image</string><string>public.movie</string></array>
</dict></array>
</dict></plist>
PL
codesign --force -s - "$APP"
echo "Built $APP"
