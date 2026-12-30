---
name: raven-quint
description: Specify transitions in Quint and reproduce ITF divergences in Odin.
---

Write the invariant independently of the implementation. Record the operation and
all inputs in the post-state, using op = "init" initially. Check with
`mise exec -- raven quint check MODEL.qnt`. Add typed dispatch callbacks
in replay and compare every observable after initialization and each action.
Never populate actual outputs from expected fields. Run `raven verify PATH` and
retain the failing ITF path and seed. Use `raven quint shrink INPUT NEW_FILE` for
deterministic step failures. Replay the shortened file before and after fixing
the implementation and keep it as a regression case.

A successful `raven quint test` reclaims its own traces after replay. For
a downstream check that reads them, scope `RAVEN_QUINT_KEEP_ALL=1` to that
invocation. Use its printed directory and seed. Failed tests and
`raven quint simulate` keep their evidence. A parallel test may be writing
to a neighboring directory.

For typed models, use `vendor/raven/examples/kv_lease/raven.model.json` as a reference. Map every input
and observable to its Quint declaration. Run `mise exec -- raven quint codegen PATH/raven.model.json` after editing the schema. Review the generated
types and adapters, then use `check-codegen` with the same manifest to detect drift.
Use the Driver callbacks to apply only decoded inputs and compare actual fields
with the expected state. Copy borrowed strings and collections before retaining
them across steps. Run `mise run verify:formal`. For a typed
failure, pass the compiled failing runner to `shrink INPUT NEW_FILE --runner BIN`
and verify the reduced trace also passes under the corrected runner.

For Odin-first projects run `mise run build:raven` and `raven ir check PACKAGE`.
Generate the executable model with `raven ir extract-quint PACKAGE -o MODEL.qnt`.
Check it with `raven quint check MODEL.qnt` and gate subsequent changes with
`raven ir check-quint PACKAGE MODEL.qnt`. Keep the action driver, input domain
and independent safety properties in a separate Quint module. Run the model
checker with `raven quint verify MODEL --invariant NAME` and report the
backend, bounds and initial states. Confirm Veil readiness with `raven veil install --check`.
Use `raven quint refute MODEL NAME` for witnesses and mutants. A simulator
miss continues to Veil. Exit 3 means no verdict. The automatic checker
refuses unknown operators and forms, including module instances and built-ins
passed by name. The selected `init` must assign every state variable without
reading state, and the selected `step` must assign every state variable.
When Raven cannot establish definedness across a named action, move its guard
into the enclosing `all`. Name an explicit backend for options outside the
automatic path. Re-extract a source
mutant to confirm that the property detects the defect.
