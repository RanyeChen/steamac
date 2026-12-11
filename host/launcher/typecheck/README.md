# typecheck — stub modules for the Swift type checker

`swift build` needs sentry-cocoa's and Sparkle's prebuilt xcframeworks (large GitHub release
assets). On a slow link that download stalls, so the launcher cannot be compiled at all.

Both SDKs are only *called* from `CrashReporting*`/`Report*` (Sentry) and `SparkleUpdates*`
(Sparkle), and every call goes through a handful of members. `stubs/` declares exactly those
members with the real signatures, so the whole launcher can still be type-checked:

```sh
./scripts/typecheck-host.sh          # 115 files, needs work/out/host built by ./build.sh host
```

Rules for editing the stubs:

- Mirror the real SDK signature — same labels, same optionality, same `throws`,
  same `@discardableResult`. A stub that is looser or stricter than the SDK turns into a false
  negative or a false positive that hides real errors.
- Do not add `@MainActor` unless the real API is main-actor isolated *and* the launcher compiles
  against it that way; isolation that the real SDK does not have produces dozens of phantom
  errors in `SparkleUpdates.swift`.
- Whatever a stub cannot model (e.g. run-time behaviour) is out of scope: this only proves the
  launcher's own code type-checks, not that Sentry/Sparkle behave.

These files are not part of the SwiftPM package (`Package.swift` only includes `Sources/`), so
`./build.sh` and `swift build` never see them.
