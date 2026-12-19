#!/bin/zsh
# A release of esoji for other Macs: Release archive (self-contained: search worker + uv inside, Developer ID,
# hardened runtime) -> Developer ID export -> DMG -> notarized by Apple -> stapled. Opens without warnings.
#
# Notarization uses an App Store Connect API key (no passwords, no Xcode sign-in). One-time setup:
#   xcrun notarytool store-credentials esoji --key ~/Developer/apple-keys/AuthKey_<KEYID>.p8 \
#     --key-id <KEYID> --issuer <Issuer ID from App Store Connect > Users and Access > Integrations>
#
# Nothing from your own library goes in it: no index, thumbnails or models.
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
profile=${NOTARY_PROFILE:-esoji}
# A new source history cannot supply the build number. Keep it above previous releases.
: "${BUILD_NUMBER:?Set a new build number above every previous upload}"
[[ "$BUILD_NUMBER" == <1-> && "$BUILD_NUMBER" -gt 140 ]] || { echo "Choose a build number above 140." >&2; exit 1; }
build=$BUILD_NUMBER
out="$root/build/release"
rm -rf "$out"; mkdir -p "$out"
cd "$root"

# Apple Silicon only: esoji's model needs it (MLX), and the face code uses Float16, which Intel Macs don't have.
# The commit it's built from goes into the app (About esoji, the log) and the stamped DMG's name.
commit=$(git -C "$root" rev-parse --short HEAD)
[[ -z $(git -C "$root" status --porcelain) ]] || commit="$commit-dirty"
xcodebuild -project esoji.xcodeproj -scheme esoji -configuration Release -destination 'generic/platform=macOS' ARCHS=arm64 \
  ESOJI_GIT_COMMIT="$commit" CURRENT_PROJECT_VERSION="$build" archive -archivePath "$out/esoji.xcarchive" -quiet
cat > "$out/export.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>method</key><string>developer-id</string>
  <key>signingStyle</key><string>manual</string>
  <key>signingCertificate</key><string>Developer ID Application</string>
  <key>teamID</key><string>${ESOJI_TEAM_ID:-KC92ZBW4T5}</string>
</dict></plist>
PLIST
xcodebuild -exportArchive -archivePath "$out/esoji.xcarchive" -exportPath "$out/export" -exportOptionsPlist "$out/export.plist" -quiet
app="$out/export/esoji.app"
codesign --verify --deep --strict "$app"

# The installer window: esoji on the left, an arrow, Applications on the right (scripts/dmg-settings.py).
dmg="$out/esoji.dmg"
uvx --from dmgbuild==1.6.7 dmgbuild -s "$root/scripts/dmg-settings.py" -D app="$app" -D root="$root" esoji "$dmg" >/dev/null
codesign --force --timestamp --sign "Developer ID Application" "$dmg"

if xcrun notarytool history --keychain-profile "$profile" >/dev/null 2>&1; then
  xcrun notarytool submit "$dmg" --keychain-profile "$profile" --wait
  xcrun stapler staple "$dmg"
  spctl --assess --type open --context context:primary-signature -v "$dmg"
else
  echo "Stopping: no notary profile '$profile' (see the setup line at the top of this script). A build for testers must be notarized." >&2
  rm -f "$dmg"
  exit 1
fi
# a release never carries debug entitlements or the developer's checkout path
if codesign -d --entitlements - "$app" 2>/dev/null | grep -q "get-task-allow"; then echo "Stopping: debug entitlement in release build" >&2; exit 1; fi
if plutil -extract LibraryRepoRoot raw "$app/Contents/Info.plist" 2>/dev/null | grep -q "/"; then echo "Stopping: release build points at a checkout" >&2; exit 1; fi
# esoji.dmg is what publish.sh uploads (the "latest" download link needs that name); the stamped copy is for
# handing builds around and telling them apart.
version=$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")
stamped="$out/esoji-$version-$commit.dmg"
cp "$dmg" "$stamped"
echo "$dmg"
echo "$stamped"
