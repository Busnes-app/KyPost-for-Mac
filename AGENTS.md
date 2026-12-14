
# DOX framework

- DOX is highly performant AGENTS.md hierarchy installed here
- Agent must follow DOX instructions across any edits

## Core Contract

- AGENTS.md files are binding work contracts for their subtrees
- Work products, source materials, instructions, records, assets, and durable docs must stay understandable from the nearest applicable AGENTS.md plus every parent AGENTS.md above it

## Read Before Editing

1. Read the root AGENTS.md
2. Identify every file or folder you expect to touch
3. Walk from the repository root to each target path
4. Read every AGENTS.md found along each route
5. If a parent AGENTS.md lists a child AGENTS.md whose scope contains the path, read that child and continue from there
6. Use the nearest AGENTS.md as the local contract and parent docs for repo-wide rules
7. If docs conflict, the closer doc controls local work details, but no child doc may weaken DOX

Do not rely on memory. Re-read the applicable DOX chain in the current session before editing.

## Update After Editing

Every meaningful change requires a DOX pass before the task is done.

Update the closest owning AGENTS.md when a change affects:

- purpose, scope, ownership, or responsibilities
- durable structure, contracts, workflows, or operating rules
- required inputs, outputs, permissions, constraints, side effects, or artifacts
- user preferences about behavior, communication, process, organization, or quality
- AGENTS.md creation, deletion, move, rename, or index contents

Update parent docs when parent-level structure, ownership, workflow, or child index changes. Update child docs when parent changes alter local rules. Remove stale or contradictory text immediately. Small edits that do not change behavior or contracts may leave docs unchanged, but the DOX pass still must happen.

- Keep this root file under 16 KB; put new detail in the child doc that owns it.
## Hierarchy

- Root AGENTS.md is the DOX rail: project-wide instructions, global preferences, durable workflow rules, and the top-level Child DOX Index
- Child AGENTS.md files own domain-specific instructions and their own Child DOX Index
- Each parent explains what its direct children cover and what stays owned by the parent
- The closer a doc is to the work, the more specific and practical it must be

## Child Doc Shape

- Create a child AGENTS.md when a folder becomes a durable boundary with its own purpose, rules, responsibilities, workflow, materials, or quality standards
- Work Guidance must reflect the current standards of the project or user instructions; if there are no specific standards or instructions yet, leave it empty
- Verification must reflect an existing check; if no verification framework exists yet, leave it empty and update it when one exists

Default section order:
- Purpose
- Ownership
- Local Contracts
- Work Guidance
- Verification
- Child DOX Index

## Style

- Keep docs concise, current, and operational
- Document stable contracts, not diary entries
- Put broad rules in parent docs and concrete details in child docs
- Prefer direct bullets with explicit names
- Do not duplicate rules across many files unless each scope needs a local version
- Delete stale notes instead of explaining history
- Trim obvious statements, repeated rules, misplaced detail, and warnings for risks that no longer exist

## Closeout

1. Re-check changed paths against the DOX chain
2. Update nearest owning docs and any affected parents or children
3. Refresh every affected Child DOX Index
4. Remove stale or contradictory text
5. Run existing verification when relevant
6. Report any docs intentionally left unchanged and why

## Testing

- Run: `xcodebuild test -scheme "KyPost" -destination 'platform=macOS'`.
- **Fuzzing is `Fuzz/`, a Linux-only SwiftPM package** run by
  `.github/workflows/fuzz.yml` for 60 s on every non-draft PR (swift.org toolchain in a
  digest-pinned `swift` image; Xcode ships no libFuzzer for Swift). Its
  target compiles the app's `PgpMimeReader.swift` and `DecryptedBody.swift`
  through symlinks, so both must stay Foundation-only; that is why
  `DecryptedBody` is not in `PgpPayload.swift`. Locally, in that image:
  `swift build -c release --product FuzzPgpMimeReader -Xswiftc
  -sanitize=fuzzer,address -Xswiftc -parse-as-library` in `Fuzz/`, then run
  `.build/release/FuzzPgpMimeReader <scratch-dir> Corpus/PgpMimeReader`. A
  crashing input stays in `Fuzz/Corpus/PgpMimeReader` as a seed with its fix.
- Code scanning is `.github/workflows/codeql.yml`: Swift from unsigned arm64
  iOS Simulator and macOS builds (both, for the `#if os()` code), plus Actions.
  Build and validate the GopenPGP XCFramework before CodeQL initializes
  tracing. Swift runs on push to `main`, weekly and by hand, not on pull
  requests. Repository default setup must stay off or its uploads are rejected.
- iOS-only code (`#if os(iOS)`, e.g. `KyIdentitySignOnCoordinatorTests`) runs
  only under an iOS destination: `xcodebuild test -scheme "KyPost"
  -destination 'platform=iOS Simulator,name=iPhone 17 Pro,OS=26.5'`. Name
  the `OS`: without it xcodebuild picks the newest runtime, and a runtime
  with no matching device fails the destination (iOS 27.1 ships only
  "iPhone Duo").
- `KyPost.xctestplan` is the shared test plan, referenced from the
  shared scheme. Both test targets set `parallelizable: false`, and that must
  stay off.
- `KyPost UITests/ScreenshotTests` is a **capture run, not a check**, and
  skips itself unless `KYPOST_SCREENSHOTS=1` is in the environment. Keep that
  skip: it drives the app for minutes, and on macOS it needs UI automation
  (`sudo DevToolsSecurity -enable`) that an ordinary machine will not have.
  Run it through `scripts/capture-screenshots.sh` — see the demo-build
  contract in `KyPost/App/AGENTS.md`.

  Swift Testing parallelizes test functions in-process by default. With it on,
  roughly one full-suite run in six aborts with SIGABRT: an uncaught
  Objective-C exception is thrown inside SwiftData/CoreData's
  `performBlockAndWait` and rethrown across the block boundary, killing the
  process. Whichever tests are in flight are then reported as failures, so the
  names change every run and are unrelated to the real fault — pure JSON and
  theme tests "fail" in 0.000s because they never ran. No single test is the
  trigger (skipping the prime suspect does not help), and the app itself is
  unaffected: it opens exactly one ModelContainer, where the suite opens dozens
  concurrently.

  Note `parallelizable` belongs on each entry in `testTargets`, not in
  `defaultOptions`, where it is silently ignored.

- **Tests never seed `URLCache.shared`.** A response stored there from the
  test process stays readable for a while after `removeAllCachedResponses()`
  (measured on macOS 27 and the iOS 26.5 simulator), so an assertion that a
  purge emptied it fails at random. Pass a private memory-only cache
  (`diskCapacity: 0`) instead, as `AccountTeardown.legacyHTTPCache`. One
  stored by an earlier process, the case the app purges, goes at once.

- **The GopenPGP binary bakes in `GODEBUG=asyncpreemptoff=1`; nothing sets
  it at run time.** Without it the embedded Go runtime kills whatever process
  links it, the shipping app as well as the test host:

  ```
  signal 16 received on thread with no signal stack
  fatal error: non-Go code disabled sigaltstack
  ```

  Signal 16 is `SIGURG`, which Go sends for async goroutine preemption; it
  lands on a thread whose alternate signal stack non-Go code has removed. In a
  macOS crash report it shows only as `EXC_CRASH (SIGABRT)` with
  `runtime.raise_trampoline` ← `runtime.asmcgocall` on the crashed thread (the
  Go frames are stripped); the text above goes to stderr. A UI launch test
  reports it as "Application 'org.kysecurity.mail' does not have a process
  ID".

  **Where it is set, and why there.** `build-gopenpgp.sh` adds
  `-X=runtime.godebugDefault=asyncpreemptoff=1` to upstream's `build.sh`
  ldflags. The runtime reads that string in `schedinit`
  (`parsedebugvars`) before any Go code runs. The alternatives do not work:
  `setenv` in the app is too late, because the c-archive runtime starts from
  an image constructor before `main`, and cmd/go rejects `asyncpreemptoff` in
  a `godebug` directive or `//go:debug` line (it accepts only the keys in
  `internal/godebugs`). A `GODEBUG` environment variable still overrides the
  default. The build script checks every slice carries the value.

  **Measured 2026-10-13** (macOS 26.5.2, Xcode 27.1, GopenPGP v3.5.2 built
  with Go 1.26.5 locally and 1.27.2 in CI, `KyPost.xctestplan` with no
  `GODEBUG`, alternating runs):
  - full `KyPost Tests`: **4 crashes in 8 runs without the baked default, 0
    in 8 with it**, then **0 in 8 more against the published pin**;
  - launching the app binary for 20 s: **3 of 8 died without it, 0 of 8 with
    it**; the launch UI test failed 1 of 8 without it, 0 of 8 with it.

  It only turns off async preemption; goroutines still yield at function
  calls. A GopenPGP rebuild that drops the flag brings the crash back in the
  app, not only in tests. If it ever returns with the flag present, a bounded
  retry keyed on this exact signature is the test-side fallback, never a
  blanket job retry.

## User Preferences

When the user requests a durable behavior change, record it here or in the relevant child AGENTS.md

## CI merge gate

- Merge gate `test` covers the application suites listed in [CONTRIBUTING.md](CONTRIBUTING.md#every-pr-must-pass-ci).

## Child DOX Index

- `Dependencies/AGENTS.md` — source-bound crypto bridge, module pins and XCFramework build.
- `docs/AGENTS.md` — mdBook manual, chapter ownership and documentation checks.
- `docs/agents/AGENTS.md` - ownership and index for detailed agent guidance; read before changing files under `docs/agents/`.

- `KyPost/App/AGENTS.md` — the dependency graph and its rebuild rule
  (`AppEnvironment` / `SingletonGraph.shared` aliasing), lifecycle/lock
  ordering at launch, the pull poll as push-mode heartbeat.
- `KyPost/Presentation/AGENTS.md` — SwiftUI views, view models, and
  components: theming (ky-ui's six pairs, saved-name migration, status
  colours), contrast and font contracts, MainActor isolation rules, compose recipient
  tokens and contact search, the macOS Message menu, and the macOS/iOS input
  deviations.

- `docs/agents/client-contracts.md` - client security, storage, mail, contacts, calendar, branding and release contracts; read before editing client behavior or release configuration.
## Product icon

App/launcher assets use the Busnes.app-site Systems stamp family. Regenerate platform sizes from the matching master in `../Busnes.app-site`; preserve resource names and adaptive foreground safe margins. This asset update does not change native theme defaults.


## README and topic guides

Keep `README.md` as the concise product overview and navigation. Detailed procedures live in `docs/DEVELOPMENT.md`, `docs/FEATURES.md`, `docs/VERIFYING-RELEASES.md` (crypto source-build and release checks; unexecuted platform checks are marked), `docs/KYCALENDAR-RSVP.md` (answering invitations through KyCalendar; the repo's copy of the suite contract), `docs/STRONG-CRYPTO.md` (TLS and OpenPGP key floors and the key inventory; a change to a key, cipher or connection updates it) and `docs/ASSURANCE-CASE.md` (threat model and security argument; a change that moves a trust boundary or a cited path updates it in the same PR). `CHANGELOG.md` records security and user-visible changes under `## Unreleased`. Update the owning topic guide and preserve README links when a procedure changes. Commands in these guides run from the repository root.
