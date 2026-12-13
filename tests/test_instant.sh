#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
out="$(mktemp -d /tmp/lidguard-selector.XXXXXX)"
trap 'rm -r "$out"' EXIT
files=()
for src in Sources/lidguard/*.swift; do
  [[ "$src" == */main.swift ]] || files+=("$src")
done
# NetUI extends AppDelegate, so keep the same dependencies as the main build.
sed '/^@main$/,$d' Sources/lidguard/main.swift > "$out/AppDelegate.swift"
swiftc -parse-as-library "${files[@]}" "$out/AppDelegate.swift" tests/instant_checks.swift -o "$out/verify"
"$out/verify"
