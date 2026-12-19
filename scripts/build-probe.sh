#!/bin/sh
# Builds Probe/ into build/LibraryProbe.app so macOS can ask for Photos access.
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root/Probe"
swift build -c release
app="$root/build/LibraryProbe.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS"
cp .build/release/LibraryProbe "$app/Contents/MacOS/LibraryProbe"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>com.santekotturi.esoji.probe</string>
  <key>CFBundleName</key><string>LibraryProbe</string>
  <key>CFBundleExecutable</key><string>LibraryProbe</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1</string>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
  <key>LSUIElement</key><true/>
  <key>NSPhotoLibraryUsageDescription</key><string>Library reads your Photos library to check what it can index. It changes nothing.</string>
</dict></plist>
PLIST
# Sign with a stable identity so macOS remembers the Photos permission across rebuilds.
# Ad-hoc signing ("-") changes identity on every build and re-triggers the prompt.
sign_id=${SIGN_ID:--}
codesign --force --sign "$sign_id" "$app"
echo "$app"
