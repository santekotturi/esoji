#!/bin/zsh
# Compile the same pinned file list as the app, verify every file and package only those files.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
out="$root/build/pack"
mkdir -p "$out"
cd "$out"
cat > main.swift <<'SWIFT'
import Foundation
let spec = ModelSpec.coreML
let directory = spec.packID
let manifest: [String: Any] = [
    "assetPackID": directory, "platforms": ["iOS"], "downloadPolicy": ["onDemand": [:]],
    "fileSelectors": spec.files.map { ["file": directory + "/" + $0.path] }
]
try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys])
    .write(to: URL(fileURLWithPath: "manifest.json"))
for file in spec.files {
    print(directory + "/" + file.path, file.url.absoluteString, file.size, file.sha256, separator: "\t")
}
SWIFT
swiftc -D PACKAGING "$root/iPhone/Esoji/ModelDownloader.swift" main.swift -o list
./list > files.tsv
verified() {
    [[ -f "$1" && $(stat -f%z "$1") == "$2" && $(shasum -a 256 "$1" | cut -d' ' -f1) == "$3" ]]
}
while IFS=$'\t' read -r file url size digest; do
    if ! verified "$file" "$size" "$digest"; then
        mkdir -p "$(dirname "$file")"
        curl --fail --location --retry 3 --output "$file.partial" "$url"
        verified "$file.partial" "$size" "$digest" || { echo "Verification failed: $file" >&2; exit 1; }
        mv "$file.partial" "$file"
    fi
done < files.tsv
tmp=$(mktemp -d "$out/package.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
xcrun ba-package package manifest.json -o "$tmp/esoji.aar"
mv "$tmp/esoji.aar" "$out/esoji.aar"
