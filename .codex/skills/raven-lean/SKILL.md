---
name: raven-lean
description: Prove Lean 4 functions, maintain scalar Odin bindings and test native calls.
---

Define the full mathematical contract first. Prove it in the owning package’s Lean proof
without sorry, admits or new axioms. Run `raven verify PATH` for the affected proof. Export a raven_ symbol
with unsigned fixed-width parameters and return type. Use
`mise exec -- raven lean bindings --all` and inspect the generated ABI diff.
Call raven_initialize once from main before invoking exports. Exercise zero,
boundary and maximum inputs with `mise run verify:graphql`. Review assumptions at the C
boundary separately from Lean theorems.
