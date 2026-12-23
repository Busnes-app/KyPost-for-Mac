# Crypto dependencies

## Purpose

Own the Go bridge and the XCFramework consumed by the Swift app.

## Ownership

- `KyPostCrypto/` owns the gomobile-compatible `pqc` boundary and shared public fixtures.
- `XWingInterop/` is test-only: `scripts/check-xwing-interop.sh` (macOS 26, CI's `macos-build`) has
  ky-primitives open what the app's `XWingCrypto.swift` seals. Nothing here ships.
- `GopenPGP/Package.swift` points to the generated local framework.
- `.github/scripts/build-gopenpgp.sh` builds it. `run-xcodebuild.sh` invokes the build.
- Xcode Cloud runs `ci_scripts/ci_post_clone.sh` to install checksum-pinned Go 1.27.5 and build the
  framework before SwiftPM resolves the local binary target. The framework workflow exercises the same hook.

## Local Contracts

- Pin GopenPGP identically in `gopenpgp.env` and `KyPostCrypto/go.mod`.
- The bridge holds no X-Wing: device enrollment and the vault use CryptoKit
  (`KyPost/Domain/Security/XWingCrypto.swift`). GopenPGP stays for OpenPGP, which CryptoKit lacks.
- Bind upstream's six packages and `pqc` into ONE framework/runtime using upstream
  `build.sh apple`. Preserve mobile/ios tags and all Apple slices.
- Preserve `-X=runtime.godebugDefault=asyncpreemptoff=1` and the per-slice check.
- The build script patches the pinned gomobile source: one architecture at a time, and a failed
  `go list` is reported instead of leaving an empty go.mod. Its anchors stop the build if a new
  gomobile differs.
- Pin gomobile in `gopenpgp.env`; source downloads use Go checksums. Builds are
  not bit-reproducible. No prebuilt-release fallback: it would omit the bridge.
- Generated upstream staging and framework stay ignored. Source builds require
  Go 1.27.x and Xcode 26; run the build script before opening the Xcode project.
- Byte slices may alias mutable Objective-C data. Wipe only owned Go copies;
  Swift owns and wipes its seed/plaintext buffers. Go key objects cannot be erased.
- JSON inspection results cross as nullable bytes, not nonnull strings with errors.
- Shared fixture bytes and source SHA-256 provenance live in `testdata/SOURCE.md`.
  Keep XCTest's embedded `PqcFixtures.swift` subset byte-identical.

## Work Guidance

Use the existing GopenPGP API for decrypt/verify; the bridge supplies only missing
packet-inspection operations. v4 sending remains unchanged in P3.

## Verification

- `cd Dependencies/KyPostCrypto && go test -race ./...`
- On macOS: `.github/scripts/build-gopenpgp.sh`, then the root product checks.
- `crypto-bridge.yml` runs race tests on Linux; native CI compiles both platforms
  and runs XCTest/Swift Testing on the iOS Simulator.

## Child DOX Index

None.
