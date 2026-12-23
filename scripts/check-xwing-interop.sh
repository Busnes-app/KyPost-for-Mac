#!/bin/bash
# The suite's Go X-Wing (ky-primitives) opens what the app's own XWingCrypto.swift seals.
# Needs macOS 26 for CryptoKit's X-Wing, and Go.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
xcrun swiftc -parse-as-library -target "$(uname -m)-apple-macos26.0" \
    "$root/KyPost/Domain/Security/XWingCrypto.swift" "$root/Dependencies/XWingInterop/seal.swift" -o "$work/seal"
cd "$root/Dependencies/XWingInterop"
XWING_SEALER="$work/seal" go test -count=1 -v ./...
