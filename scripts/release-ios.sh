#!/bin/zsh
# Sign both targets automatically or with two explicit App Store profiles. Export locally by default.
# BUILD_NUMBER=... ASC_KEY_ID=... ASC_ISSUER=... scripts/release-ios.sh [--upload]
# An upload goes to App Store Connect processing only. Never submit for review here.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"
destination=export
case "${1:-}" in
  --upload) destination=upload ;;
  "") ;;
  *) echo 'Usage: scripts/release-ios.sh [--upload]' >&2; exit 2 ;;
esac
: "${BUILD_NUMBER:?Select a new build above all prior uploads}"
[[ "$BUILD_NUMBER" == <1-> && "$BUILD_NUMBER" -gt 140 ]] || { echo "Choose a build number above 140" >&2; exit 1; }
: "${ASC_KEY_ID:?Set ASC_KEY_ID}"
: "${ASC_ISSUER:?Set ASC_ISSUER}"
key=${ASC_KEY_PATH:-$HOME/Developer/apple-keys/AuthKey_$ASC_KEY_ID.p8}
[[ -f "$key" ]] || { echo "Missing App Store Connect key" >&2; exit 1; }
[[ -d iPhone/Esoji/FaceModel/FaceNet.mlpackage ]] || { echo "Build FaceNet first (iPhone/README.md)." >&2; exit 1; }
(cd iPhone && xcodegen generate --quiet)
if [[ "$destination" == upload && -n $(git status --porcelain) ]]; then
    echo "Commit changes before uploading a release." >&2
    exit 1
fi
bash scripts/check-safety.sh
out="$root/build/release-ios/$BUILD_NUMBER"
mkdir -p "$out"
auth=(-allowProvisioningUpdates -authenticationKeyPath "$key" -authenticationKeyID "$ASC_KEY_ID"
      -authenticationKeyIssuerID "$ASC_ISSUER")
signing=("${auth[@]}")
if [[ -n "${ASC_APP_PROFILE:-}" || -n "${ASC_EXTENSION_PROFILE:-}" ]]; then
    : "${ASC_APP_PROFILE:?Set ASC_APP_PROFILE}" "${ASC_EXTENSION_PROFILE:?Set ASC_EXTENSION_PROFILE}"
    # Only the two app targets consume these settings. Swift package bundles must stay unsigned.
    signing=(ESOJI_SIGN_STYLE=Manual "ESOJI_SIGN_IDENTITY=Apple Distribution"
        "ESOJI_APP_PROFILE=$ASC_APP_PROFILE" "ESOJI_EXTENSION_PROFILE=$ASC_EXTENSION_PROFILE")
fi
xcodebuild -project iPhone/Esoji.xcodeproj -scheme Esoji -configuration Release -destination 'generic/platform=iOS' \
  -archivePath "$out/Esoji.xcarchive" -derivedDataPath "$root/build/release-device" \
  -onlyUsePackageVersionsFromResolvedFile CURRENT_PROJECT_VERSION="$BUILD_NUMBER" "${signing[@]}" archive \
  2>&1 | tee "$out/archive.log" | grep -E 'error:|warning:|ARCHIVE|Signing Identity'
cat > "$out/ExportOptions.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
  <key>method</key><string>app-store-connect</string>
  <key>destination</key><string>$destination</string>
  <key>teamID</key><string>KC92ZBW4T5</string>
  <key>uploadSymbols</key><true/>
  <key>manageAppVersionAndBuildNumber</key><false/>
</dict></plist>
PLIST
# A team key without cloud signing access can use local distribution profiles instead.
# The app and extension each need a profile with the shared App Group entitlement.
if [[ -n "${ASC_APP_PROFILE:-}" ]]; then
    /usr/libexec/PlistBuddy -c "Add :signingStyle string manual" \
      -c "Add :signingCertificate string Apple Distribution" \
      -c "Add :provisioningProfiles dict" \
      -c "Add :provisioningProfiles:com.santekotturi.esoji string $ASC_APP_PROFILE" \
      -c "Add :provisioningProfiles:com.santekotturi.esoji.ModelAssets string $ASC_EXTENSION_PROFILE" \
      "$out/ExportOptions.plist"
fi
xcodebuild -exportArchive -archivePath "$out/Esoji.xcarchive" -exportOptionsPlist "$out/ExportOptions.plist" \
  -exportPath "$out/export" "${auth[@]}"
echo "Build $BUILD_NUMBER finished ($destination)."
