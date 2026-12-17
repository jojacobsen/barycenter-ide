# Vendored Highlightr

Upstream: https://github.com/raspu/Highlightr, tag `2.3.0`
(commit `05e7fcc63b33925cd0c1faaa205cdd5681e7bbef`), MIT, see `LICENSE`.

## Why vendored

Upstream loads its resources through SwiftPM's generated `Bundle.module`. That
accessor only looks in the `.app`'s root and in the build machine's absolute
`.build/…` path, and calls `fatalError` when neither exists. A packaged macOS app
keeps resource bundles in `Contents/Resources`, so `Highlightr()` aborted the
process on every Mac except the one that built it.

## The change

`src/classes/Highlightr.swift`: `init` uses `Highlightr.resourceBundle()` instead
of `Bundle.module`. It probes `Contents/Resources`, the bundle root and the
executable's folder for `Highlightr_Highlightr.bundle` and never aborts.
Nothing else is changed.

When upstream fixes this, switch `Package.swift` back to the remote package and
delete this folder.
