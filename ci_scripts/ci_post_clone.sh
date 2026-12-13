#!/bin/bash
# SwiftPM resolves the local binary target immediately after this hook.
set -euo pipefail
root=${CI_PRIMARY_REPOSITORY_PATH:?}
version=go1.27.5
case "$(uname -m)" in
    arm64) arch=arm64; sha=fc3e42ad253316ca380b8c79650e5949a2070035240bcba14020400eef19d2b0 ;;
    x86_64) arch=amd64; sha=830cfc7aa9cac957f03908131bee2a0e0e5d5b22f1596e2b5dcdd8740e1ee597 ;;
    *) echo 'Unsupported macOS architecture' >&2; exit 1 ;;
esac
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
echo "Installing $version for darwin/$arch"
curl --fail --silent --show-error --location --proto '=https' --retry 3 \
    "https://go.dev/dl/$version.darwin-$arch.tar.gz" -o "$work/go.tar.gz"
echo "$sha  $work/go.tar.gz" | shasum -a 256 -c -
tar -xzf "$work/go.tar.gz" -C "$work"
export GOROOT="$work/go" GOTOOLCHAIN=local
export PATH="$GOROOT/bin:$PATH"
go version
xcodebuild -version
"$root/.github/scripts/build-gopenpgp.sh"
test -s "$root/Dependencies/GopenPGP/gopenpgp.xcframework/Info.plist"
