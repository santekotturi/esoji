#!/bin/zsh
# Publish the Mac DMG to an existing repository. Only --page updates the site.
# --screenshots updates the standalone screenshot release from local assets.
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
repo=${RELEASES_REPO:-santekotturi/esoji}
if [[ "${1:-}" == "--page" ]]; then
  # The source repository owns README.md. Only copy explicit website files.
  [[ -d "$root/public" ]] || { echo "Edit the root Pages files directly in the source repository."; exit 1; }
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/esoji-site.XXXXXX")
  trap 'rm -rf "$tmp"' EXIT
  gh repo clone "$repo" "$tmp" -- -q --single-branch --branch main
  for f in index.html privacy.html support.html og.png og-icon.png; do
    cp "$root/public/$f" "$tmp/$f"
    git -C "$tmp" add -- "$f"
  done
  if ! git -C "$tmp" diff --cached --quiet; then
    git -C "$tmp" commit -q -m "Update esoji website"
    git -C "$tmp" push -q origin HEAD:main
  fi
  exit 0
fi

if [[ "${1:-}" == "--screenshots" ]]; then
  site=$root
  [[ ! -d "$root/public" ]] || site=$root/public
  shots=()
  for n in $(grep -Eho 'screenshots/[A-Za-z0-9_-]+\.(png|jpg)' "$site/README.md" "$site/index.html" | sort -u); do
    f="$root/docs/$n"
    [[ -f "$f" ]] || { echo "Stopping: the page shows $n but docs/$n is missing." >&2; exit 1; }
    shots+=("$f")
  done
  (( ${#shots} )) || { echo "Stopping: the page shows no screenshots." >&2; exit 1; }
  if ! gh release view screenshots --repo "$repo" >/dev/null 2>&1; then
    gh release create screenshots --repo "$repo" --title "README screenshots" --latest=false \
      --notes "Images the README shows. Not part of a version; replaced as the app changes." >/dev/null
  fi
  gh release upload screenshots "${shots[@]}" --repo "$repo" --clobber
  echo "Uploaded ${#shots} screenshots: https://github.com/$repo/releases/tag/screenshots"
  exit 0
fi

[[ $# -eq 0 ]] || { echo "Usage: scripts/publish.sh [--page|--screenshots]" >&2; exit 2; }
dmg="$root/build/release/esoji.dmg"
app="$root/build/release/export/esoji.app"

[[ -f "$dmg" && -d "$app" ]] || { echo "Stopping: no build/release/esoji.dmg. Run scripts/release.sh first." >&2; exit 1; }
xcrun stapler validate "$dmg" >/dev/null || { echo "Stopping: the DMG isn't notarized and stapled." >&2; exit 1; }
spctl --assess --type open --context context:primary-signature "$dmg" 2>/dev/null || { echo "Stopping: Gatekeeper rejects the DMG." >&2; exit 1; }

version=$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")
build=$(plutil -extract CFBundleVersion raw "$app/Contents/Info.plist")
tag="v$version"
sha=$(shasum -a 256 "$dmg" | cut -d' ' -f1)
size=$(du -h "$dmg" | cut -f1 | tr -d ' ')
[[ -z $(git -C "$root" status --porcelain) ]] || { echo "Stopping: uncommitted changes; a release is built from committed source." >&2; exit 1; }

if gh release view "$tag" --repo "$repo" >/dev/null 2>&1; then
  echo "Stopping: $repo already has $tag. Bump MARKETING_VERSION in esoji.xcodeproj and run release.sh again." >&2
  exit 1
fi

gh release create "$tag" "$dmg" --repo "$repo" --title "esoji $version" --notes "$(cat <<NOTES
**Download:** esoji.dmg ($size). Open it and drag esoji to Applications.

Needs a Mac with Apple Silicon and macOS 26 or later. Signed with Developer ID and notarized by Apple.

- Version $version (build $build)
- SHA-256: \`$sha\`
- Built $(date +%Y-%m-%d) from this repository's source
NOTES
)"
echo "https://github.com/$repo/releases/latest/download/esoji.dmg"
