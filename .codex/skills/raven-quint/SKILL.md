---
name: raven-quint
description: Specify transitions in Quint and reproduce ITF divergences in Odin.
---

Write, simulate and model check a new or changed model at the design stage, before
the Odin code. When that part of the code is finished, run its model and replay
again. The models of the other parts wait for the final `mise run test`.

Write the invariant independently of the implementation. Record the operation and
all inputs in the post-state, using op = "init" initially. Build the CLI with
`mise run build:raven` and confirm it reports Veil ready with
`mise exec -- .raven/raven veil install --check`. For a finite model run
`raven quint verify MODEL --invariant NAME` and report the engine and bounds.
Use `raven quint refute MODEL NAME` for witnesses and mutants. Refutation
starts in the Rust simulator and continues to Veil on a miss. Exit 3 means
no verdict. Keep unknown or unsupported cases visible in the report.

Add typed dispatch callbacks
in replay and compare every observable after initialization and each action.
Never populate actual outputs from expected fields. Run `mise run replay` and
retain the failing ITF path and seed. Use `raven quint shrink INPUT NEW_FILE` for
deterministic step failures. Replay the shortened file before and after fixing
the implementation and keep it as a regression case.

For typed models, start from examples/kv_lease/raven.model.json. Map every input
and observable to its Quint declaration. Run `mise exec -- raven-quint codegen
examples/kv_lease/raven.model.json` after editing the schema. Review the generated
types and adapters, then use `check-codegen` with the same manifest to detect drift.
Use the Driver callbacks to apply only decoded inputs and compare actual fields
with the expected state. Copy borrowed strings and collections before retaining
them across steps. Run `mise run test:itf` and `mise run test:quint`. For a typed
failure, pass the compiled failing runner to `shrink INPUT NEW_FILE --runner BIN`
and verify the reduced trace also passes under the corrected runner.
