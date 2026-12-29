---
name: odin-coding
description: Implement, build and test Odin packages with mise and Raven.
---

Start with `mise install` in a trusted checkout. Run `mise exec -- odin check src`
and `mise exec -- odin check replay` for fast feedback. Use `mise run build` for the
linked application. Keep transitions in a package independent of IO. Choose fixed
integer widths at the FFI boundary and document overflow and allocation ownership.
Use defer for owned allocations. Borrowed trace rows expire at the end of replay.
Run `mise run build:raven` for the vendored CLI and use `.raven/raven` from
the checkout root. Keep verification products under `.raven`.
While working, run the tests of the changed package. Run the complete `mise run test` once,
on the final version before a merge or release, as "When to verify" in AGENTS.md describes. Report model coverage and proof scope separately.
