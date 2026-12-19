#!/bin/zsh
# Everyday build of esoji for this Mac: Xcode project, Debug configuration. The search worker runs from this checkout.
# Uses ad hoc signing unless ESOJI_SIGN_IDENTITY names a local signing identity.
# A stable certificate keeps macOS's Photos permission across builds; with ad hoc signing macOS may ask again.
# Releases: scripts/release.sh, or esoji.xcodeproj > Product > Archive > Distribute App.
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"
if [[ -n "${ESOJI_SIGN_IDENTITY:-}" && "$ESOJI_SIGN_IDENTITY" != "-" ]]; then
  signing=(CODE_SIGN_IDENTITY="$ESOJI_SIGN_IDENTITY" CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM="${ESOJI_TEAM:-}")
else
  signing=(CODE_SIGN_IDENTITY="-" DEVELOPMENT_TEAM="" CODE_SIGN_STYLE=Manual)
  echo "Signing ad hoc (no ESOJI_SIGN_IDENTITY). macOS may ask for Photos access again after each build." >&2
fi
xcodebuild -project esoji.xcodeproj -scheme esoji -configuration Debug -derivedDataPath build/xcode \
  "${signing[@]}" ESOJI_GIT_COMMIT="$(git rev-parse --short HEAD 2>/dev/null)$([[ -n $(git status --porcelain 2>/dev/null) ]] && echo -dirty)" build -quiet
rm -rf "$root/build/esoji.app"
cp -R "$root/build/xcode/Build/Products/Debug/esoji.app" "$root/build/esoji.app"

# Keep development builds separate from a user's installed copy unless explicitly requested.
if [[ "${ESOJI_INSTALL:-}" == 1 && -z "${ESOJI_NO_INSTALL:-}" ]]; then
  if pgrep -x esoji >/dev/null; then
    echo "esoji is running: quit it, then run this again to update /Applications/esoji.app" >&2
  else
    rm -rf /Applications/esoji.app
    ditto "$root/build/esoji.app" /Applications/esoji.app
    echo "/Applications/esoji.app"
  fi
fi
echo "$root/build/esoji.app"
