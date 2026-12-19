#!/bin/zsh
# Runs the search box's on-device understanding (App/Sources/Library/Services/OnDeviceSearch.swift) on a few
# queries and prints each plan with its latency. Apple Intelligence only; touches no photos and no index.
# Usage: scripts/check-on-device-search.sh ["a query" ...]
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat > "$tmp/main.swift" <<'SWIFT'
import Foundation

@main struct Check {
    @MainActor static func main() async {
        var queries = Array(CommandLine.arguments.dropFirst())
        if queries.isEmpty {
            queries = ["the dog on a summit", "sunsets from the van trip last summer", "Alex in Yosemite",
                       "whiteboard from Tuesday", "beach but no people"]
        }
        if let why = OnDeviceSearch.unavailableReason { print("unavailable: \(why)"); return }
        print("model: \(OnDeviceSearch.modelName ?? "on-device (macOS 26)")")
        let t0 = Date(); OnDeviceSearch.prewarm()
        print(String(format: "prewarm call: %.3f s", Date().timeIntervalSince(t0)))
        for q in queries {
            let o = await OnDeviceSearch.understand(q)
            let json = o.plan.flatMap { try? JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys]) }
                .flatMap { String(data: $0, encoding: .utf8) } ?? "-"
            print(String(format: "%.2f s  %@\n        %@", o.seconds, q, o.error ?? json))
        }
    }
}
SWIFT
xcrun swiftc -O -swift-version 5 -parse-as-library -target arm64-apple-macos26.0 \
  "$root/App/Sources/Library/Services/OnDeviceSearch.swift" "$tmp/main.swift" -o "$tmp/check"
# ESOJI_CHECK_SIGN=<identity>: sign like the app (hardened runtime) first, to show no entitlement is needed
[[ -n "${ESOJI_CHECK_SIGN:-}" ]] && codesign --force --options runtime --sign "$ESOJI_CHECK_SIGN" "$tmp/check" && codesign -dv "$tmp/check" 2>&1 | grep -E "flags|Authority=" | head -2
"$tmp/check" "$@"
